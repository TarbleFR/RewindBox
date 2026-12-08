"""Lot 27: Fix Lot 25 shader NRE & 10 spilled ImageStore handles, remove heavy .FMZ/.FTZ IR bloat slowing SSBU/Hogwarts, fix 7.57 s compute draw-wait priority, trim 98%-failing SkippableDrawWait, and eliminate synchronous ProgramCheckLink stalls during shader cache load.

Root causes proven by physical iPhone IPA 902 (segment 6, Hogwarts Legacy 0100f7e00c70e000, pid 4915) and user report
that Super Smash Bros. Ultimate launch became slower on IPA 902:

1. Optimizer.cs (Lot 25 NullReferenceException in 1/2419 Hogwarts shaders):
   - TryLowerSampleMaskComparison called `resultShuffle.SetDest(1, null)` without shrinking `_dests`, leaving
     `DestsCount == 2` with `_dests[1] == null` after `TurnIntoCopy(sample.Dest)`. StructuredProgram.cs:163 iterates
     `outDestsCount = operation.DestsCount - 1` and passes `null` to `GetOperand`, throwing `NullReferenceException`.
   - Fix: clear all extra dests (`1..DestsCount-1`), then assign `resultShuffle.Dest = resultShuffle.GetDest(0)` so
     `_dests` shrinks to length 1 before `TurnIntoCopy`, and guard `SampleMaskSourceLane` against null operands.

2. BindlessElimination.cs (10 remaining unrecovered spilled `ImageStore TextureBuffer` handles in Hogwarts Legacy):
   - IPA 902 logged 10 remaining `Failed to find handle source for bindless access of type "imageBuffer".
     [ImageStore TextureBuffer Bindless handle=Load.LocalMemory(0x0, 0x293)]` (and `0x125`) because
     `RecoverLocalMemoryHandles` explicitly skipped `!tex.Inst.IsImage()`.
   - Fix: allow `RecoverLocalMemoryHandles` to also recover exact single-constant-buffer handles (`Other == null`) for
     `ImageLoad`/`ImageStore`/`ImageAtomic` `TextureBuffer` accesses (never falling back to whole-pool binding), unwrap
     `Instruction.Copy` chains when tracing spilled local-memory stores, and guard `tex.SourcesCount > 0`.

3. InstEmitFloatArithmetic.cs, InstEmitFloatComparison.cs, DiskCacheHostStorage.cs (SSBU slower launch + 17.4 GiB
   Hogwarts translation garbage / 15.2 s GC pauses / 206.5 ms average MTLLibrary compile time):
   - Lot 25 emitted 5-6 extra IR operations + int/float bitcasts (`BitwiseAnd`, `ICompareEqual`/`ICompareLessUnsigned`,
     `BitwiseOr`, `ConditionalSelect`) on every FP32 `FFMA.FMZ`/`FMUL.FMZ` and `FSET.FTZ`/`FSETP.FTZ`/`FCMP.FTZ` across
     ALL shaders of ALL games (including SSBU), inflating SPIR-V/MSL size, translation memory, and Metal compile times.
     `seedds/nxnative`'s own notes confirm `.FMZ` had no visible difference on Maxwell, while Hogwarts Legacy already runs
     RewindBox's output-boundary `SpirvNanScrub` plus zero-overhead `GlslNMin`/`GlslNMax`/`GlslNClamp`, `SampleMask`,
     `RecoverLocalMemoryHandles`, `c[1]` GlobalToStorage exclusion, and `EarlyFragmentTests`/`DepthReplacing` guard.
   - Fix: remove the per-instruction `.FMZ`/`.FTZ` IR bitcast expansion in `InstEmitFloatArithmetic.cs` and
     `InstEmitFloatComparison.cs`, and bump `UnscrubbedCodeGenVersion` to `7353 + 0x5242_0004` so caches built with
     `0x5242_0003` refresh once cleanly into lean shaders.

4. ShaderCollection.cs (7.57 s compute pipeline compile freeze in IPA 902 segment 6):
   - `TryWaitForBackgroundComputePipeline` never called `PromotePipelineCompile`, never resolved the scheduler task
     (`head`), and passed `head: null` to `WaitForPipelineAtDraw(task)` (`moved first 0, held 0, raised 0`).
   - `QueueBackgroundComputePipeline` also discarded `out _` without promoting queued compute compiles.
   - Fix: mirror graphics' `_graphicsPipelineScheduledCompiles` + `_initialGraphicsWarmUpTask` +
     `ResolveScheduledCompile` for compute (`_computePipelineScheduledCompiles`, `_initialComputeWarmUpTask`,
     `ResolveScheduledComputeCompile`), promote both wrapper and scheduler task, and pass `head` to
     `WaitForPipelineAtDraw(task, head)`.

5. BackgroundCompilationScheduler.cs (98%-failing `SkippableDrawWait` wasting 524 ms on render thread):
   - Segment 6 logged 148/151 timeouts (`2.0%` hit rate, `524.4 ms` wasted, up to `148.3 ms` in one 5 s window) with
     `CapMs = 4` / `ElapsedShare = 8` while Metal pipeline compiles take ~200+ ms.
   - Fix: reduce `SkippableDrawWait.CapMs` to `1` and `ElapsedShare` to `16` to cut wasted render-thread stalls while
     retaining a 1 ms peek for already-completing compiles.

6. ThreadedProgram.cs & ParallelDiskCacheLoader.cs (SSBU & Hogwarts shader cache launch speed + rebuild RAM):
   - Segment 6 logged 2,045 synchronous `ProgramCheckLink` `InvokeCommand` round-trips (`2 815 ms` on Hogwarts; even
     more on SSBU's ~12.6k cache) because `ThreadedProgram.CheckProgramLink` never checked `_publishedLinkStatus`
     already published by `ProgramQueue.ProcessQueue()`, and `ParallelDiskCacheLoader` used a 6-item validation cap
     (an NVIDIA OpenGL driver workaround) and called blocking-on-miss `CheckProgramLink(false)` every 8 entries.
   - Fix: return `_publishedLinkStatus` lock-free in `ThreadedProgram.CheckProgramLink` when already final (`Success` or
     `Failure`), raise the Vulkan-only validation window to 32 with an 8-program non-blocking cushion in
     `CheckCompilation()` (leaving OpenGL unchanged), and cap guest translation worker threads to
     `Math.Clamp(Environment.ProcessorCount - 1, 2, 4)` (4 on 6-core A18 Pro instead of 8) to halve translation heap
     spikes and GC pauses during cache rebuilds.

No physical iPhone FPS, launch-time, or RAM gain claimed until measured on device. Fail closed on drift.
"""
from __future__ import annotations

import hashlib
from pathlib import Path

from adapt_session import once

OPTIMIZER = 'src/Ryujinx.Graphics.Shader/Translation/Optimizations/Optimizer.cs'
BINDLESS_ELIMINATION = 'src/Ryujinx.Graphics.Shader/Translation/Optimizations/BindlessElimination.cs'
INST_EMIT_FLOAT_ARITH = 'src/Ryujinx.Graphics.Shader/Instructions/InstEmitFloatArithmetic.cs'
INST_EMIT_FLOAT_CMP = 'src/Ryujinx.Graphics.Shader/Instructions/InstEmitFloatComparison.cs'
DISK_CACHE_HOST_STORAGE = 'src/Ryujinx.Graphics.Gpu/Shader/DiskCache/DiskCacheHostStorage.cs'
PARALLEL_DISK_CACHE_LOADER = 'src/Ryujinx.Graphics.Gpu/Shader/DiskCache/ParallelDiskCacheLoader.cs'
THREADED_PROGRAM = 'src/Ryujinx.Graphics.GAL/Multithreading/Resources/ThreadedProgram.cs'
SHADER_COLLECTION = 'src/Ryujinx.Graphics.Vulkan/ShaderCollection.cs'
BG_SCHEDULER = 'src/Ryujinx.Graphics.Vulkan/BackgroundCompilationScheduler.cs'

BASELINE = {
    OPTIMIZER: '243da61662d725c10ca0dbb2191b9b551e6f77a95431f14dbe50ac0f1e574d52',
    BINDLESS_ELIMINATION: 'bb15c535e7db1afdbf9bd2547b821f20e436f039d051a45a90f43176ea4d7159',
    INST_EMIT_FLOAT_ARITH: 'e545603274af2992ca635a25f85762e52367ee2e7ac538a0862121f5e805f7d0',
    INST_EMIT_FLOAT_CMP: '7b68a1d5e08abf00e9686d44c44dc8672747dd3e1ff245821e7db3b86def5c92',
    DISK_CACHE_HOST_STORAGE: '0966293f3383201a403828d60ea8b8501879f84a6cb8c741bb199b178c6773a3',
    PARALLEL_DISK_CACHE_LOADER: 'be43b041459f3c51f2e379f242c9320fcf6ecabcefd5501affadf392389a8a69',
    THREADED_PROGRAM: '9e4249e32452891484c46f1f79ba9878a4e45f8f70cd38706d86870056fd20e7',
    SHADER_COLLECTION: 'abbc66e7bcee8f2f447e17255d2d5fc989e90c3a43d409a6b44014f00d3476c3',
    BG_SCHEDULER: '9a9885935f7d7c67adcbc26509f2b56cd766abacd05f02e23b9f925b9180b652',
}

# 1. Optimizer.cs: fix SampleMask shuffle dest shrinking NRE + null operand guard
OPT_SHUFFLE_OLD = '''            if (resultShuffle != null)
            {
                if (resultShuffle.DestsCount > 1)
                {
                    resultShuffle.SetDest(1, null);
                }

                resultShuffle.TurnIntoCopy(sample.Dest);
            }'''

OPT_SHUFFLE_NEW = '''            if (resultShuffle != null)
            {
                if (resultShuffle.DestsCount > 1)
                {
                    // RewindBox (adapt_shader_fixes_lean_compute_priority_and_launch_speed): shrink _dests to
                    // length 1 so StructuredProgram never sees a trailing null out-dest after TurnIntoCopy.
                    for (int destIndex = 1; destIndex < resultShuffle.DestsCount; destIndex++)
                    {
                        resultShuffle.SetDest(destIndex, null);
                    }

                    resultShuffle.Dest = resultShuffle.GetDest(0);
                }

                resultShuffle.TurnIntoCopy(sample.Dest);
            }'''

OPT_LANE_OLD = '''        private static int? SampleMaskSourceLane(Operand value, Dictionary<Operand, int?> laneOf, int depth)
        {
            if (value.Type is OperandType.Constant or OperandType.ConstantBuffer)'''

OPT_LANE_NEW = '''        private static int? SampleMaskSourceLane(Operand value, Dictionary<Operand, int?> laneOf, int depth)
        {
            if (value == null)
            {
                return null;
            }

            if (value.Type is OperandType.Constant or OperandType.ConstantBuffer)'''

# 2. BindlessElimination.cs: recover exact single-cbuf spilled handles for ImageStore/ImageLoad/ImageAtomic TextureBuffer too
BE_COLLECT_OLD = '''                    else if (node.Value is TextureOperation tex &&
                        (tex.Flags & TextureFlags.Bindless) != 0 &&
                        !tex.Inst.IsImage() &&
                        (tex.Type & SamplerType.Mask) == SamplerType.TextureBuffer &&
                        tex.GetSource(0).AsgOp is Operation { Inst: Instruction.Load, StorageKind: StorageKind.LocalMemory })
                    {
                        reads.Add(node);
                    }'''

BE_COLLECT_NEW = '''                    else if (node.Value is TextureOperation tex &&
                        (tex.Flags & TextureFlags.Bindless) != 0 &&
                        (tex.Type & SamplerType.Mask) == SamplerType.TextureBuffer &&
                        tex.SourcesCount > 0 &&
                        UnwrapLocalMemoryLoad(tex.GetSource(0)) != null)
                    {
                        reads.Add(node);
                    }'''

BE_APPLY_OLD = '''            foreach (LinkedListNode<INode> node in reads)
            {
                TextureOperation tex = (TextureOperation)node.Value;
                Operation load = (Operation)tex.GetSource(0).AsgOp;
                if (!loads.TryGetValue(load, out LocalScan start))
                {
                    continue;
                }

                if (!resolved.TryGetValue(load, out LocalConstHandle? handle))
                {
                    handle = FindSpilledConstHandle(start, loads);
                    resolved.Add(load, handle);
                }

                if (handle is not LocalConstHandle fixedHandle)
                {
                    continue;
                }

                Operand source = new(OperandType.ConstantBuffer, fixedHandle.Word);
                if (fixedHandle.Other is int other)
                {
                    Operand combined = OperandHelper.Local();
                    node.List.AddBefore(node, new Operation(Instruction.BitwiseOr, combined, source, new Operand(OperandType.ConstantBuffer, other)));
                    source = combined;
                }

                tex.SetSource(0, source);
            }'''

BE_APPLY_NEW = '''            foreach (LinkedListNode<INode> node in reads)
            {
                TextureOperation tex = (TextureOperation)node.Value;
                Operation load = UnwrapLocalMemoryLoad(tex.GetSource(0));
                if (load == null || !loads.TryGetValue(load, out LocalScan start))
                {
                    continue;
                }

                if (!resolved.TryGetValue(load, out LocalConstHandle? handle))
                {
                    handle = FindSpilledConstHandle(start, loads);
                    resolved.Add(load, handle);
                }

                if (handle is not LocalConstHandle fixedHandle)
                {
                    continue;
                }

                // Image ops only accept an exact single constant-buffer handle (never a combined texture+sampler pair).
                if (tex.Inst.IsImage() && fixedHandle.Other.HasValue)
                {
                    continue;
                }

                Operand source = new(OperandType.ConstantBuffer, fixedHandle.Word);
                if (fixedHandle.Other is int other)
                {
                    Operand combined = OperandHelper.Local();
                    node.List.AddBefore(node, new Operation(Instruction.BitwiseOr, combined, source, new Operand(OperandType.ConstantBuffer, other)));
                    source = combined;
                }

                tex.SetSource(0, source);
            }'''

BE_STORED_OLD = '''                else if (stored.AsgOp is Operation reload && loads.TryGetValue(reload, out LocalScan previous))
                {
                    pending.Push(previous);
                }
                else
                {
                    LocalConstHandle? handle = ExtractConstantHandle(stored);
                    if (!handle.HasValue || (common.HasValue && common != handle))
                    {
                        return null;
                    }

                    common = handle;
                }
            }

            return common;
        }

        private static LocalConstHandle? ExtractConstantHandle(Operand value)
        {
            if (value.Type == OperandType.ConstantBuffer)
            {
                return new LocalConstHandle(value.Value, null);
            }

            if (value.AsgOp is Operation { Inst: Instruction.BitwiseOr } combine &&
                combine.GetSource(0) is { Type: OperandType.ConstantBuffer } left &&
                combine.GetSource(1) is { Type: OperandType.ConstantBuffer } right)
            {
                return new LocalConstHandle(Math.Min(left.Value, right.Value), Math.Max(left.Value, right.Value));
            }

            return null;
        }'''

BE_STORED_NEW = '''                else
                {
                    Operand unwrapped = UnwrapCopies(stored);
                    if (unwrapped?.AsgOp is Operation reload && loads.TryGetValue(reload, out LocalScan previous))
                    {
                        pending.Push(previous);
                    }
                    else
                    {
                        LocalConstHandle? handle = ExtractConstantHandle(unwrapped);
                        if (!handle.HasValue || (common.HasValue && common != handle))
                        {
                            return null;
                        }

                        common = handle;
                    }
                }
            }

            return common;
        }

        private static Operand UnwrapCopies(Operand value)
        {
            for (int depth = 0; depth < 8 && value != null; depth++)
            {
                if (value.AsgOp is Operation { Inst: Instruction.Copy, SourcesCount: > 0 } copy)
                {
                    value = copy.GetSource(0);
                    continue;
                }

                break;
            }

            return value;
        }

        private static Operation UnwrapLocalMemoryLoad(Operand value)
        {
            Operand unwrapped = UnwrapCopies(value);
            return unwrapped?.AsgOp is Operation { Inst: Instruction.Load, StorageKind: StorageKind.LocalMemory } load
                ? load
                : null;
        }

        private static LocalConstHandle? ExtractConstantHandle(Operand value)
        {
            if (value == null)
            {
                return null;
            }

            if (value.Type == OperandType.ConstantBuffer)
            {
                return new LocalConstHandle(value.Value, null);
            }

            if (value.AsgOp is Operation { Inst: Instruction.BitwiseOr, SourcesCount: >= 2 } combine)
            {
                Operand left = UnwrapCopies(combine.GetSource(0));
                Operand right = UnwrapCopies(combine.GetSource(1));

                if (left is { Type: OperandType.ConstantBuffer } &&
                    right is { Type: OperandType.ConstantBuffer })
                {
                    return new LocalConstHandle(Math.Min(left.Value, right.Value), Math.Max(left.Value, right.Value));
                }
            }

            return null;
        }'''

# 3. InstEmitFloatArithmetic.cs: revert unconditional per-instruction .FMZ bitcast IR bloat
ARITH_CALLS_OLD = '''            EmitFfma(context, Instruction.FP32, srcA, srcB, srcC, op.Dest, op.NegA, op.NegC, op.Sat, op.WriteCC, fmz: op.Fmz == Fmz.Fmz);
        }

        public static void FfmaI(EmitterContext context)
        {
            InstFfmaI op = context.GetOp<InstFfmaI>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcImm(context, Imm20ToFloat(op.Imm20));
            Operand srcC = GetSrcReg(context, op.SrcC);

            EmitFfma(context, Instruction.FP32, srcA, srcB, srcC, op.Dest, op.NegA, op.NegC, op.Sat, op.WriteCC, fmz: op.Fmz == Fmz.Fmz);
        }

        public static void FfmaC(EmitterContext context)
        {
            InstFfmaC op = context.GetOp<InstFfmaC>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcCbuf(context, op.CbufSlot, op.CbufOffset);
            Operand srcC = GetSrcReg(context, op.SrcC);

            EmitFfma(context, Instruction.FP32, srcA, srcB, srcC, op.Dest, op.NegA, op.NegC, op.Sat, op.WriteCC, fmz: op.Fmz == Fmz.Fmz);
        }

        public static void FfmaRc(EmitterContext context)
        {
            InstFfmaRc op = context.GetOp<InstFfmaRc>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcReg(context, op.SrcC);
            Operand srcC = GetSrcCbuf(context, op.CbufSlot, op.CbufOffset);

            EmitFfma(context, Instruction.FP32, srcA, srcB, srcC, op.Dest, op.NegA, op.NegC, op.Sat, op.WriteCC, fmz: op.Fmz == Fmz.Fmz);
        }

        public static void Ffma32i(EmitterContext context)
        {
            InstFfma32i op = context.GetOp<InstFfma32i>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcImm(context, op.Imm32);
            Operand srcC = GetSrcReg(context, op.Dest);

            EmitFfma(context, Instruction.FP32, srcA, srcB, srcC, op.Dest, op.NegA, op.NegC, op.Sat, op.WriteCC, fmz: op.Fmz == Fmz.Fmz);
        }

        public static void FmulR(EmitterContext context)
        {
            InstFmulR op = context.GetOp<InstFmulR>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcReg(context, op.SrcB);

            EmitFmul(context, Instruction.FP32, op.Scale, srcA, srcB, op.Dest, op.NegA, op.Sat, op.WriteCC, fmz: op.Fmz == Fmz.Fmz);
        }

        public static void FmulI(EmitterContext context)
        {
            InstFmulI op = context.GetOp<InstFmulI>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcImm(context, Imm20ToFloat(op.Imm20));

            EmitFmul(context, Instruction.FP32, op.Scale, srcA, srcB, op.Dest, op.NegA, op.Sat, op.WriteCC, fmz: op.Fmz == Fmz.Fmz);
        }

        public static void FmulC(EmitterContext context)
        {
            InstFmulC op = context.GetOp<InstFmulC>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcCbuf(context, op.CbufSlot, op.CbufOffset);

            EmitFmul(context, Instruction.FP32, op.Scale, srcA, srcB, op.Dest, op.NegA, op.Sat, op.WriteCC, fmz: op.Fmz == Fmz.Fmz);
        }

        public static void Fmul32i(EmitterContext context)
        {
            InstFmul32i op = context.GetOp<InstFmul32i>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcImm(context, op.Imm32);

            EmitFmul(context, Instruction.FP32, MultiplyScale.NoScale, srcA, srcB, op.Dest, false, op.Sat, op.WriteCC, fmz: op.Fmz == Fmz.Fmz);
        }'''

ARITH_CALLS_NEW = '''            EmitFfma(context, Instruction.FP32, srcA, srcB, srcC, op.Dest, op.NegA, op.NegC, op.Sat, op.WriteCC);
        }

        public static void FfmaI(EmitterContext context)
        {
            InstFfmaI op = context.GetOp<InstFfmaI>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcImm(context, Imm20ToFloat(op.Imm20));
            Operand srcC = GetSrcReg(context, op.SrcC);

            EmitFfma(context, Instruction.FP32, srcA, srcB, srcC, op.Dest, op.NegA, op.NegC, op.Sat, op.WriteCC);
        }

        public static void FfmaC(EmitterContext context)
        {
            InstFfmaC op = context.GetOp<InstFfmaC>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcCbuf(context, op.CbufSlot, op.CbufOffset);
            Operand srcC = GetSrcReg(context, op.SrcC);

            EmitFfma(context, Instruction.FP32, srcA, srcB, srcC, op.Dest, op.NegA, op.NegC, op.Sat, op.WriteCC);
        }

        public static void FfmaRc(EmitterContext context)
        {
            InstFfmaRc op = context.GetOp<InstFfmaRc>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcReg(context, op.SrcC);
            Operand srcC = GetSrcCbuf(context, op.CbufSlot, op.CbufOffset);

            EmitFfma(context, Instruction.FP32, srcA, srcB, srcC, op.Dest, op.NegA, op.NegC, op.Sat, op.WriteCC);
        }

        public static void Ffma32i(EmitterContext context)
        {
            InstFfma32i op = context.GetOp<InstFfma32i>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcImm(context, op.Imm32);
            Operand srcC = GetSrcReg(context, op.Dest);

            EmitFfma(context, Instruction.FP32, srcA, srcB, srcC, op.Dest, op.NegA, op.NegC, op.Sat, op.WriteCC);
        }

        public static void FmulR(EmitterContext context)
        {
            InstFmulR op = context.GetOp<InstFmulR>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcReg(context, op.SrcB);

            EmitFmul(context, Instruction.FP32, op.Scale, srcA, srcB, op.Dest, op.NegA, op.Sat, op.WriteCC);
        }

        public static void FmulI(EmitterContext context)
        {
            InstFmulI op = context.GetOp<InstFmulI>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcImm(context, Imm20ToFloat(op.Imm20));

            EmitFmul(context, Instruction.FP32, op.Scale, srcA, srcB, op.Dest, op.NegA, op.Sat, op.WriteCC);
        }

        public static void FmulC(EmitterContext context)
        {
            InstFmulC op = context.GetOp<InstFmulC>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcCbuf(context, op.CbufSlot, op.CbufOffset);

            EmitFmul(context, Instruction.FP32, op.Scale, srcA, srcB, op.Dest, op.NegA, op.Sat, op.WriteCC);
        }

        public static void Fmul32i(EmitterContext context)
        {
            InstFmul32i op = context.GetOp<InstFmul32i>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcImm(context, op.Imm32);

            EmitFmul(context, Instruction.FP32, MultiplyScale.NoScale, srcA, srcB, op.Dest, false, op.Sat, op.WriteCC);
        }'''

ARITH_EMIT_OLD = '''        private static void EmitFfma(
            EmitterContext context,
            Instruction fpType,
            Operand srcA,
            Operand srcB,
            Operand srcC,
            int rd,
            bool negateB,
            bool negateC,
            bool saturate,
            bool writeCC,
            bool fmz = false)
        {
            bool isFP64 = fpType == Instruction.FP64;

            srcB = context.FPNegate(srcB, negateB, fpType);
            srcC = context.FPNegate(srcC, negateC, fpType);

            Operand res = context.FPFusedMultiplyAdd(srcA, srcB, srcC, fpType);
            res = FPApplyFmz(context, fmz && !isFP64, srcA, srcB, res, srcC);
            res = context.FPSaturate(res, saturate, fpType);

            SetDest(context, res, rd, isFP64);

            SetFPZnFlags(context, res, writeCC, fpType);
        }

        private static void EmitFmul(
            EmitterContext context,
            Instruction fpType,
            MultiplyScale scale,
            Operand srcA,
            Operand srcB,
            int rd,
            bool negateB,
            bool saturate,
            bool writeCC,
            bool fmz = false)
        {
            bool isFP64 = fpType == Instruction.FP64;

            srcB = context.FPNegate(srcB, negateB, fpType);

            bool fmzAlwaysZero = false;
            Operand fmzZero = fmz && !isFP64 ? FPFmzZeroFactor(context, srcA, srcB, out fmzAlwaysZero) : null;

            Operand res;
            if (fmzAlwaysZero)
            {
                res = ConstF(0);
            }
            else
            {
                if (scale != MultiplyScale.NoScale)
                {
                    Operand scaleConst = scale switch
                    {
                        MultiplyScale.D2 => ConstF(0.5f),
                        MultiplyScale.D4 => ConstF(0.25f),
                        MultiplyScale.D8 => ConstF(0.125f),
                        MultiplyScale.M2 => ConstF(2f),
                        MultiplyScale.M4 => ConstF(4f),
                        MultiplyScale.M8 => ConstF(8f),
                        _ => ConstF(1f), // Invalid, behave as if it had no scale.
                    };

                    if (scaleConst.AsFloat() == 1f)
                    {
                        context.TranslatorContext.GpuAccessor.Log($"Invalid FP multiply scale \\"{scale}\\".");
                    }

                    if (isFP64)
                    {
                        scaleConst = context.FP32ConvertToFP64(scaleConst);
                    }

                    srcA = context.FPMultiply(srcA, scaleConst, fpType);
                }

                res = context.FPMultiply(srcA, srcB, fpType);
                if (fmzZero != null)
                {
                    res = context.ConditionalSelect(fmzZero, ConstF(0), res);
                }
            }

            res = context.FPSaturate(res, saturate, fpType);

            SetDest(context, res, rd, isFP64);

            SetFPZnFlags(context, res, writeCC, fpType);
        }'''

ARITH_EMIT_NEW = '''        // RewindBox (adapt_shader_fixes_lean_compute_priority_and_launch_speed): omit per-instruction .FMZ bitcast expansion (SpirvNanScrub + NMin/NMax/NClamp avoid IR/Metal compile bloat).
        private static void EmitFfma(
            EmitterContext context,
            Instruction fpType,
            Operand srcA,
            Operand srcB,
            Operand srcC,
            int rd,
            bool negateB,
            bool negateC,
            bool saturate,
            bool writeCC)
        {
            bool isFP64 = fpType == Instruction.FP64;

            srcB = context.FPNegate(srcB, negateB, fpType);
            srcC = context.FPNegate(srcC, negateC, fpType);

            Operand res = context.FPSaturate(context.FPFusedMultiplyAdd(srcA, srcB, srcC, fpType), saturate, fpType);

            SetDest(context, res, rd, isFP64);

            SetFPZnFlags(context, res, writeCC, fpType);
        }

        private static void EmitFmul(
            EmitterContext context,
            Instruction fpType,
            MultiplyScale scale,
            Operand srcA,
            Operand srcB,
            int rd,
            bool negateB,
            bool saturate,
            bool writeCC)
        {
            bool isFP64 = fpType == Instruction.FP64;

            srcB = context.FPNegate(srcB, negateB, fpType);

            if (scale != MultiplyScale.NoScale)
            {
                Operand scaleConst = scale switch
                {
                    MultiplyScale.D2 => ConstF(0.5f),
                    MultiplyScale.D4 => ConstF(0.25f),
                    MultiplyScale.D8 => ConstF(0.125f),
                    MultiplyScale.M2 => ConstF(2f),
                    MultiplyScale.M4 => ConstF(4f),
                    MultiplyScale.M8 => ConstF(8f),
                    _ => ConstF(1f), // Invalid, behave as if it had no scale.
                };

                if (scaleConst.AsFloat() == 1f)
                {
                    context.TranslatorContext.GpuAccessor.Log($"Invalid FP multiply scale \\"{scale}\\".");
                }

                if (isFP64)
                {
                    scaleConst = context.FP32ConvertToFP64(scaleConst);
                }

                srcA = context.FPMultiply(srcA, scaleConst, fpType);
            }

            Operand res = context.FPSaturate(context.FPMultiply(srcA, srcB, fpType), saturate, fpType);

            SetDest(context, res, rd, isFP64);

            SetFPZnFlags(context, res, writeCC, fpType);
        }'''

# 4. InstEmitFloatComparison.cs: revert unconditional per-instruction .FTZ bitcast IR bloat
CMP_CALLS_OLD = '''            EmitFcmp(context, op.FComp, srcA, srcB, srcC, op.Dest, op.Ftz);
        }

        public static void FcmpI(EmitterContext context)
        {
            InstFcmpI op = context.GetOp<InstFcmpI>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcImm(context, Imm20ToFloat(op.Imm20));
            Operand srcC = GetSrcReg(context, op.SrcC);

            EmitFcmp(context, op.FComp, srcA, srcB, srcC, op.Dest, op.Ftz);
        }

        public static void FcmpC(EmitterContext context)
        {
            InstFcmpC op = context.GetOp<InstFcmpC>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcCbuf(context, op.CbufSlot, op.CbufOffset);
            Operand srcC = GetSrcReg(context, op.SrcC);

            EmitFcmp(context, op.FComp, srcA, srcB, srcC, op.Dest, op.Ftz);
        }

        public static void FcmpRc(EmitterContext context)
        {
            InstFcmpRc op = context.GetOp<InstFcmpRc>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcReg(context, op.SrcC);
            Operand srcC = GetSrcCbuf(context, op.CbufSlot, op.CbufOffset);

            EmitFcmp(context, op.FComp, srcA, srcB, srcC, op.Dest, op.Ftz);
        }

        public static void FsetR(EmitterContext context)
        {
            InstFsetR op = context.GetOp<InstFsetR>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcReg(context, op.SrcB);

            EmitFset(context, op.FComp, op.Bop, srcA, srcB, op.SrcPred, op.SrcPredInv, op.Dest, op.AbsA, op.AbsB, op.NegA, op.NegB, op.BVal, op.WriteCC, ftz: op.Ftz);
        }

        public static void FsetC(EmitterContext context)
        {
            InstFsetC op = context.GetOp<InstFsetC>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcCbuf(context, op.CbufSlot, op.CbufOffset);

            EmitFset(context, op.FComp, op.Bop, srcA, srcB, op.SrcPred, op.SrcPredInv, op.Dest, op.AbsA, op.AbsB, op.NegA, op.NegB, op.BVal, op.WriteCC, ftz: op.Ftz);
        }

        public static void FsetI(EmitterContext context)
        {
            InstFsetI op = context.GetOp<InstFsetI>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcImm(context, Imm20ToFloat(op.Imm20));

            EmitFset(context, op.FComp, op.Bop, srcA, srcB, op.SrcPred, op.SrcPredInv, op.Dest, op.AbsA, op.AbsB, op.NegA, op.NegB, op.BVal, op.WriteCC, ftz: op.Ftz);
        }

        public static void FsetpR(EmitterContext context)
        {
            InstFsetpR op = context.GetOp<InstFsetpR>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcReg(context, op.SrcB);

            EmitFsetp(
                context,
                op.FComp,
                op.Bop,
                srcA,
                srcB,
                op.SrcPred,
                op.SrcPredInv,
                op.DestPred,
                op.DestPredInv,
                op.AbsA,
                op.AbsB,
                op.NegA,
                op.NegB,
                op.WriteCC,
                ftz: op.Ftz);
        }

        public static void FsetpI(EmitterContext context)
        {
            InstFsetpI op = context.GetOp<InstFsetpI>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcImm(context, Imm20ToFloat(op.Imm20));

            EmitFsetp(
                context,
                op.FComp,
                op.Bop,
                srcA,
                srcB,
                op.SrcPred,
                op.SrcPredInv,
                op.DestPred,
                op.DestPredInv,
                op.AbsA,
                op.AbsB,
                op.NegA,
                op.NegB,
                op.WriteCC,
                ftz: op.Ftz);
        }

        public static void FsetpC(EmitterContext context)
        {
            InstFsetpC op = context.GetOp<InstFsetpC>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcCbuf(context, op.CbufSlot, op.CbufOffset);

            EmitFsetp(
                context,
                op.FComp,
                op.Bop,
                srcA,
                srcB,
                op.SrcPred,
                op.SrcPredInv,
                op.DestPred,
                op.DestPredInv,
                op.AbsA,
                op.AbsB,
                op.NegA,
                op.NegB,
                op.WriteCC,
                ftz: op.Ftz);
        }'''

CMP_CALLS_NEW = '''            EmitFcmp(context, op.FComp, srcA, srcB, srcC, op.Dest);
        }

        public static void FcmpI(EmitterContext context)
        {
            InstFcmpI op = context.GetOp<InstFcmpI>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcImm(context, Imm20ToFloat(op.Imm20));
            Operand srcC = GetSrcReg(context, op.SrcC);

            EmitFcmp(context, op.FComp, srcA, srcB, srcC, op.Dest);
        }

        public static void FcmpC(EmitterContext context)
        {
            InstFcmpC op = context.GetOp<InstFcmpC>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcCbuf(context, op.CbufSlot, op.CbufOffset);
            Operand srcC = GetSrcReg(context, op.SrcC);

            EmitFcmp(context, op.FComp, srcA, srcB, srcC, op.Dest);
        }

        public static void FcmpRc(EmitterContext context)
        {
            InstFcmpRc op = context.GetOp<InstFcmpRc>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcReg(context, op.SrcC);
            Operand srcC = GetSrcCbuf(context, op.CbufSlot, op.CbufOffset);

            EmitFcmp(context, op.FComp, srcA, srcB, srcC, op.Dest);
        }

        public static void FsetR(EmitterContext context)
        {
            InstFsetR op = context.GetOp<InstFsetR>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcReg(context, op.SrcB);

            EmitFset(context, op.FComp, op.Bop, srcA, srcB, op.SrcPred, op.SrcPredInv, op.Dest, op.AbsA, op.AbsB, op.NegA, op.NegB, op.BVal, op.WriteCC);
        }

        public static void FsetC(EmitterContext context)
        {
            InstFsetC op = context.GetOp<InstFsetC>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcCbuf(context, op.CbufSlot, op.CbufOffset);

            EmitFset(context, op.FComp, op.Bop, srcA, srcB, op.SrcPred, op.SrcPredInv, op.Dest, op.AbsA, op.AbsB, op.NegA, op.NegB, op.BVal, op.WriteCC);
        }

        public static void FsetI(EmitterContext context)
        {
            InstFsetI op = context.GetOp<InstFsetI>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcImm(context, Imm20ToFloat(op.Imm20));

            EmitFset(context, op.FComp, op.Bop, srcA, srcB, op.SrcPred, op.SrcPredInv, op.Dest, op.AbsA, op.AbsB, op.NegA, op.NegB, op.BVal, op.WriteCC);
        }

        public static void FsetpR(EmitterContext context)
        {
            InstFsetpR op = context.GetOp<InstFsetpR>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcReg(context, op.SrcB);

            EmitFsetp(
                context,
                op.FComp,
                op.Bop,
                srcA,
                srcB,
                op.SrcPred,
                op.SrcPredInv,
                op.DestPred,
                op.DestPredInv,
                op.AbsA,
                op.AbsB,
                op.NegA,
                op.NegB,
                op.WriteCC);
        }

        public static void FsetpI(EmitterContext context)
        {
            InstFsetpI op = context.GetOp<InstFsetpI>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcImm(context, Imm20ToFloat(op.Imm20));

            EmitFsetp(
                context,
                op.FComp,
                op.Bop,
                srcA,
                srcB,
                op.SrcPred,
                op.SrcPredInv,
                op.DestPred,
                op.DestPredInv,
                op.AbsA,
                op.AbsB,
                op.NegA,
                op.NegB,
                op.WriteCC);
        }

        public static void FsetpC(EmitterContext context)
        {
            InstFsetpC op = context.GetOp<InstFsetpC>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcCbuf(context, op.CbufSlot, op.CbufOffset);

            EmitFsetp(
                context,
                op.FComp,
                op.Bop,
                srcA,
                srcB,
                op.SrcPred,
                op.SrcPredInv,
                op.DestPred,
                op.DestPredInv,
                op.AbsA,
                op.AbsB,
                op.NegA,
                op.NegB,
                op.WriteCC);
        }'''

CMP_EMIT_OLD = '''        private static void EmitFcmp(EmitterContext context, FComp cmpOp, Operand srcA, Operand srcB, Operand srcC, int rd, bool ftz = false)
        {
            Operand cmpSrc = ftz ? FlushDenormal(context, srcC) : srcC;
            Operand cmpRes = GetFPComparison(context, cmpOp, cmpSrc, ConstF(0));

            Operand res = context.ConditionalSelect(cmpRes, srcA, srcB);

            context.Copy(GetDest(rd), res);
        }

        private static void EmitFset(
            EmitterContext context,
            FComp cmpOp,
            BoolOp logicOp,
            Operand srcA,
            Operand srcB,
            int srcPred,
            bool srcPredInv,
            int rd,
            bool absoluteA,
            bool absoluteB,
            bool negateA,
            bool negateB,
            bool boolFloat,
            bool writeCC,
            bool isFP64 = false,
            bool ftz = false)
        {
            Instruction fpType = isFP64 ? Instruction.FP64 : Instruction.FP32;

            srcA = context.FPAbsNeg(srcA, absoluteA, negateA, fpType);
            srcB = context.FPAbsNeg(srcB, absoluteB, negateB, fpType);

            if (ftz && !isFP64)
            {
                (srcA, srcB) = FlushDenormalForCompare(context, srcA, srcB, ftz: true);
            }

            Operand res = GetFPComparison(context, cmpOp, srcA, srcB, fpType);
            Operand pred = GetPredicate(context, srcPred, srcPredInv);

            res = GetPredLogicalOp(context, logicOp, res, pred);

            Operand dest = GetDest(rd);

            if (boolFloat)
            {
                res = context.ConditionalSelect(res, ConstF(1), Const(0));

                context.Copy(dest, res);

                SetFPZnFlags(context, res, writeCC);
            }
            else
            {
                context.Copy(dest, res);

                SetZnFlags(context, res, writeCC, extended: false);
            }
        }

        private static void EmitFsetp(
            EmitterContext context,
            FComp cmpOp,
            BoolOp logicOp,
            Operand srcA,
            Operand srcB,
            int srcPred,
            bool srcPredInv,
            int destPred,
            int destPredInv,
            bool absoluteA,
            bool absoluteB,
            bool negateA,
            bool negateB,
            bool writeCC,
            bool isFP64 = false,
            bool ftz = false)
        {
            Instruction fpType = isFP64 ? Instruction.FP64 : Instruction.FP32;

            srcA = context.FPAbsNeg(srcA, absoluteA, negateA, fpType);
            srcB = context.FPAbsNeg(srcB, absoluteB, negateB, fpType);

            if (ftz && !isFP64)
            {
                (srcA, srcB) = FlushDenormalForCompare(context, srcA, srcB, ftz: true);
            }

            Operand p0Res = GetFPComparison(context, cmpOp, srcA, srcB, fpType);'''

CMP_EMIT_NEW = '''        // RewindBox (adapt_shader_fixes_lean_compute_priority_and_launch_speed): omit per-instruction .FTZ bitcast expansion (SpirvNanScrub + NMin/NMax/NClamp avoid IR/Metal compile bloat).
        private static void EmitFcmp(EmitterContext context, FComp cmpOp, Operand srcA, Operand srcB, Operand srcC, int rd)
        {
            Operand cmpRes = GetFPComparison(context, cmpOp, srcC, ConstF(0));

            Operand res = context.ConditionalSelect(cmpRes, srcA, srcB);

            context.Copy(GetDest(rd), res);
        }

        private static void EmitFset(
            EmitterContext context,
            FComp cmpOp,
            BoolOp logicOp,
            Operand srcA,
            Operand srcB,
            int srcPred,
            bool srcPredInv,
            int rd,
            bool absoluteA,
            bool absoluteB,
            bool negateA,
            bool negateB,
            bool boolFloat,
            bool writeCC,
            bool isFP64 = false)
        {
            Instruction fpType = isFP64 ? Instruction.FP64 : Instruction.FP32;

            srcA = context.FPAbsNeg(srcA, absoluteA, negateA, fpType);
            srcB = context.FPAbsNeg(srcB, absoluteB, negateB, fpType);

            Operand res = GetFPComparison(context, cmpOp, srcA, srcB, fpType);
            Operand pred = GetPredicate(context, srcPred, srcPredInv);

            res = GetPredLogicalOp(context, logicOp, res, pred);

            Operand dest = GetDest(rd);

            if (boolFloat)
            {
                res = context.ConditionalSelect(res, ConstF(1), Const(0));

                context.Copy(dest, res);

                SetFPZnFlags(context, res, writeCC);
            }
            else
            {
                context.Copy(dest, res);

                SetZnFlags(context, res, writeCC, extended: false);
            }
        }

        private static void EmitFsetp(
            EmitterContext context,
            FComp cmpOp,
            BoolOp logicOp,
            Operand srcA,
            Operand srcB,
            int srcPred,
            bool srcPredInv,
            int destPred,
            int destPredInv,
            bool absoluteA,
            bool absoluteB,
            bool negateA,
            bool negateB,
            bool writeCC,
            bool isFP64 = false)
        {
            Instruction fpType = isFP64 ? Instruction.FP64 : Instruction.FP32;

            srcA = context.FPAbsNeg(srcA, absoluteA, negateA, fpType);
            srcB = context.FPAbsNeg(srcB, absoluteB, negateB, fpType);

            Operand p0Res = GetFPComparison(context, cmpOp, srcA, srcB, fpType);'''

# 5. DiskCacheHostStorage.cs: bump UnscrubbedCodeGenVersion so bloated 0x5242_0003 caches refresh cleanly once
DC_VER_OLD = '''        private const uint UnscrubbedCodeGenVersion = 7353 + 0x5242_0003; // RewindBox: adapt_bindless, adapt_bindless_sources, adapt_nxnative_hogwarts_shader_fixes'''

DC_VER_NEW = '''        private const uint UnscrubbedCodeGenVersion = 7353 + 0x5242_0004; // RewindBox: adapt_bindless, adapt_bindless_sources, adapt_nxnative_hogwarts_shader_fixes, adapt_shader_fixes_lean_compute_priority_and_launch_speed'''

# 6. ParallelDiskCacheLoader.cs: cap translation threads on Apple Silicon + Vulkan 32-in-flight / 8-cushion validation
PDCL_THREADS_OLD = '''        private const int ThreadCount = 8;'''

PDCL_THREADS_NEW = '''        // RewindBox (adapt_shader_fixes_lean_compute_priority_and_launch_speed): cap parallel guest translation
        // workers (4 on 6-core A18 Pro vs 8) to halve managed heap spikes and GC pauses during cache rebuilds.
        private static readonly int ThreadCount = Math.Clamp(Environment.ProcessorCount - 1, 2, 4);'''

PDCL_FIELDS_OLD = '''        private readonly int _backendParallelCompileThreads;'''

PDCL_FIELDS_NEW = '''        private readonly int _backendParallelCompileThreads;
        private readonly int _vulkanMinInFlightValidation;'''

PDCL_CTOR_OLD = '''            _backendParallelCompileThreads = Math.Min(Environment.ProcessorCount, 8); // Must be kept in sync with the backend code.'''

PDCL_CTOR_NEW = '''            // RewindBox (adapt_shader_fixes_lean_compute_priority_and_launch_speed): on Vulkan, CheckProgramLink
            // completes once vkCreateShaderModule finishes (initial pipelines warm up detached), without the NVIDIA
            // OpenGL in-flight cap. A 32-program window with an 8-program non-blocking cushion lets ProgramQueue
            // publish final statuses before CheckCompilation/EnqueueForValidation inspect them, avoiding sync waits.
            bool isVulkan = _context.Capabilities.Api == TargetApi.Vulkan;
            _backendParallelCompileThreads = isVulkan ? 32 : Math.Min(Environment.ProcessorCount, 8);
            _vulkanMinInFlightValidation = isVulkan ? 8 : 0;'''

PDCL_CHECK_OLD = '''            while (_validationQueue.TryPeek(out ProgramEntry entry))
            {
                ProgramLinkStatus result = entry.CachedProgram.HostProgram.CheckProgramLink(false);'''

PDCL_CHECK_NEW = '''            while (_validationQueue.Count > _vulkanMinInFlightValidation && _validationQueue.TryPeek(out ProgramEntry entry))
            {
                ProgramLinkStatus result = entry.CachedProgram.HostProgram.CheckProgramLink(false);'''

# 7. ThreadedProgram.cs: lock-free fast-path when final link status is already published
TP_CHECK_OLD = '''        public unsafe ProgramLinkStatus CheckProgramLink(bool blocking)
        {
            ResultBox<ProgramLinkStatus> box = new();
            _renderer.New<ProgramCheckLinkCommand>()->Set(Ref(this), blocking, Ref(box));
            _renderer.InvokeCommand();

            return box.Result;
        }'''

TP_CHECK_NEW = '''        public unsafe ProgramLinkStatus CheckProgramLink(bool blocking)
        {
            // RewindBox (adapt_shader_fixes_lean_compute_priority_and_launch_speed): return a final status already
            // published by ProgramQueue.ProcessQueue or an earlier check without a synchronous InvokeCommand wait.
            ProgramLinkStatus published = (ProgramLinkStatus)Volatile.Read(ref _publishedLinkStatus);

            if (published != ProgramLinkStatus.Incomplete)
            {
                return published;
            }

            ResultBox<ProgramLinkStatus> box = new();
            _renderer.New<ProgramCheckLinkCommand>()->Set(Ref(this), blocking, Ref(box));
            _renderer.InvokeCommand();

            return box.Result;
        }'''

# 8. ShaderCollection.cs: mirror graphics draw-wait priority & promotion for compute pipelines
SC_FIELDS_OLD = '''        private HashTableSlim<SpecData, Task> _computePipelineBackgroundQueue;'''

SC_FIELDS_NEW = '''        private HashTableSlim<SpecData, Task> _computePipelineBackgroundQueue;
        // RewindBox (adapt_shader_fixes_lean_compute_priority_and_launch_speed): mirror graphics draw-wait priority
        // tracking so compute waits move their real scheduler item first, hold speculative workers, and raise QoS.
        private HashTableSlim<SpecData, Task> _computePipelineScheduledCompiles;
        private Task _initialComputeWarmUpTask;'''

SC_REG_OLD = '''                    if (!_computePipelineBackgroundQueue.TryGetValue(ref key, out _))
                    {
                        _computePipelineBackgroundQueue.Add(ref key, task);
                    }'''

SC_REG_NEW = '''                    if (!_computePipelineBackgroundQueue.TryGetValue(ref key, out _))
                    {
                        _computePipelineBackgroundQueue.Add(ref key, task);
                        _initialComputeWarmUpTask = task; // RewindBox (adapt_shader_fixes_lean_compute_priority_and_launch_speed)
                    }'''

SC_RESOLVE_OLD = '''                if (ReferenceEquals(task, _initialGraphicsWarmUpTask))
                {
                    return Volatile.Read(ref _initialPipelineCompileTask);
                }
            }

            return task;
        }'''

SC_RESOLVE_NEW = '''                if (ReferenceEquals(task, _initialGraphicsWarmUpTask))
                {
                    return Volatile.Read(ref _initialPipelineCompileTask);
                }
            }

            return task;
        }

        // RewindBox (adapt_shader_fixes_lean_compute_priority_and_launch_speed): mirror ResolveScheduledCompile for compute.
        private Task ResolveScheduledComputeCompile(ref SpecData key, Task task)
        {
            if (!DrawWaitPolicy.Enabled || task == null)
            {
                return null;
            }

            lock (_pipelineCacheLock)
            {
                if (_computePipelineScheduledCompiles != null &&
                    _computePipelineScheduledCompiles.TryGetValue(ref key, out Task scheduled) &&
                    scheduled != null)
                {
                    return scheduled;
                }

                if (ReferenceEquals(task, _initialComputeWarmUpTask))
                {
                    return Volatile.Read(ref _initialPipelineCompileTask);
                }
            }

            return task;
        }'''

SC_WAIT_COMPUTE_OLD = '''            if (!task.IsCompleted)
            {
                PromoteBackgroundCompilation();

                try
                {
                    _gd.BackgroundCompilationScheduler.WaitForPipelineAtDraw(task); // RewindBox (adapt_draw_wait_lanes)
                }
                catch (AggregateException)
                {
                    // The dispatch compiles the pipeline itself.
                }
            }'''

SC_WAIT_COMPUTE_NEW = '''            if (!task.IsCompleted)
            {
                PromoteBackgroundCompilation();
                _gd.BackgroundCompilationScheduler.PromotePipelineCompile(task);

                Task head = ResolveScheduledComputeCompile(ref key, task);

                if (head != null && !ReferenceEquals(head, task))
                {
                    _gd.BackgroundCompilationScheduler.PromotePipelineCompile(head);
                }

                try
                {
                    _gd.BackgroundCompilationScheduler.WaitForPipelineAtDraw(task, head); // RewindBox (adapt_shader_fixes_lean_compute_priority_and_launch_speed)
                }
                catch (AggregateException)
                {
                    // The dispatch compiles the pipeline itself.
                }
            }'''

SC_QUEUE_COMPUTE_OLD = '''                if (_computePipelineBackgroundQueue != null &&
                    _computePipelineBackgroundQueue.TryGetValue(ref key, out _))
                {
                    PromoteBackgroundCompilation();

                    return true;
                }

                task = CompileQueuedComputePipeline(state.Clone(), key);
                (_computePipelineBackgroundQueue ??= new()).Add(ref key, task);'''

SC_QUEUE_COMPUTE_NEW = '''                if (_computePipelineBackgroundQueue != null &&
                    _computePipelineBackgroundQueue.TryGetValue(ref key, out Task queued))
                {
                    PromoteBackgroundCompilation();
                    _gd.BackgroundCompilationScheduler.PromotePipelineCompile(queued);

                    if (DrawWaitPolicy.Enabled &&
                        _computePipelineScheduledCompiles != null &&
                        _computePipelineScheduledCompiles.TryGetValue(ref key, out Task scheduled) &&
                        scheduled != null &&
                        !ReferenceEquals(scheduled, queued))
                    {
                        _gd.BackgroundCompilationScheduler.PromotePipelineCompile(scheduled);
                    }

                    return true;
                }

                _lastScheduledPipelineCompile = null;
                task = CompileQueuedComputePipeline(state.Clone(), key);
                (_computePipelineBackgroundQueue ??= new()).Add(ref key, task);

                if (DrawWaitPolicy.Enabled && _lastScheduledPipelineCompile != null && !task.IsCompleted)
                {
                    _computePipelineScheduledCompiles ??= new();
                    _computePipelineScheduledCompiles.Remove(ref key);
                    _computePipelineScheduledCompiles.Add(ref key, _lastScheduledPipelineCompile);
                }

                _lastScheduledPipelineCompile = null;'''

SC_CLEANUP_COMPUTE_OLD = '''                lock (_pipelineCacheLock)
                {
                    _computePipelineBackgroundQueue?.Remove(ref key);
                }'''

SC_CLEANUP_COMPUTE_NEW = '''                lock (_pipelineCacheLock)
                {
                    _computePipelineBackgroundQueue?.Remove(ref key);
                    _computePipelineScheduledCompiles?.Remove(ref key);
                }'''

# 9. BackgroundCompilationScheduler.cs: trim 98%-failing SkippableDrawWait budget
BGS_WAIT_OLD = '''        internal const int CapMs = 4;
        internal const int ElapsedShare = 8;'''

BGS_WAIT_NEW = '''        // RewindBox (adapt_shader_fixes_lean_compute_priority_and_launch_speed): Metal pipeline compiles average
        // ~200+ ms so 4 ms brief waits timed out 98% of the time on IPA 902 (148/151, 524 ms wasted). Trim to 1 ms
        // with slower recharge while keeping a brief peek for already-completing compiles.
        internal const int CapMs = 1;
        internal const int ElapsedShare = 16;'''


def apply(source: Path) -> list[Path]:
    for rel, expected in BASELINE.items():
        path = source / rel
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        assert actual == expected, f'{rel} digest drift: {actual} != {expected}'

    opt = source / OPTIMIZER
    once(opt, OPT_SHUFFLE_OLD, OPT_SHUFFLE_NEW)
    once(opt, OPT_LANE_OLD, OPT_LANE_NEW)

    be = source / BINDLESS_ELIMINATION
    once(be, BE_COLLECT_OLD, BE_COLLECT_NEW)
    once(be, BE_APPLY_OLD, BE_APPLY_NEW)
    once(be, BE_STORED_OLD, BE_STORED_NEW)

    arith = source / INST_EMIT_FLOAT_ARITH
    once(arith, ARITH_CALLS_OLD, ARITH_CALLS_NEW)
    once(arith, ARITH_EMIT_OLD, ARITH_EMIT_NEW)

    fcmp = source / INST_EMIT_FLOAT_CMP
    once(fcmp, CMP_CALLS_OLD, CMP_CALLS_NEW)
    once(fcmp, CMP_EMIT_OLD, CMP_EMIT_NEW)

    dchs = source / DISK_CACHE_HOST_STORAGE
    once(dchs, DC_VER_OLD, DC_VER_NEW)

    pdcl = source / PARALLEL_DISK_CACHE_LOADER
    once(pdcl, PDCL_THREADS_OLD, PDCL_THREADS_NEW)
    once(pdcl, PDCL_FIELDS_OLD, PDCL_FIELDS_NEW)
    once(pdcl, PDCL_CTOR_OLD, PDCL_CTOR_NEW)
    once(pdcl, PDCL_CHECK_OLD, PDCL_CHECK_NEW)

    tp = source / THREADED_PROGRAM
    once(tp, TP_CHECK_OLD, TP_CHECK_NEW)

    sc = source / SHADER_COLLECTION
    once(sc, SC_FIELDS_OLD, SC_FIELDS_NEW)
    once(sc, SC_REG_OLD, SC_REG_NEW)
    once(sc, SC_RESOLVE_OLD, SC_RESOLVE_NEW)
    once(sc, SC_WAIT_COMPUTE_OLD, SC_WAIT_COMPUTE_NEW)
    once(sc, SC_QUEUE_COMPUTE_OLD, SC_QUEUE_COMPUTE_NEW)
    once(sc, SC_CLEANUP_COMPUTE_OLD, SC_CLEANUP_COMPUTE_NEW)

    bgs = source / BG_SCHEDULER
    once(bgs, BGS_WAIT_OLD, BGS_WAIT_NEW)

    return [source / rel for rel in BASELINE]
