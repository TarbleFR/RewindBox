"""Lot 25: Hogwarts Legacy & Apple Silicon Maxwell->SPIR-V shader fixes inspired by seedds/nxnative (MIT).

Credits & License Attribution:
Several shader translator passes and Maxwell/Metal semantics in this adapter are adapted from the open-source
NXNative project (https://github.com/seedds/nxnative, Copyright (c) 2026 seedds, MIT License), which documented
and verified these fixes directly on Hogwarts Legacy (0100F7E00C70E000, Unreal Engine 4.27) on Apple Silicon.

Changes across 13 files (10 Ryujinx.Graphics.Shader upstream files + BindlessElimination.cs + SpirvGenerator.cs +
DiskCacheHostStorage.cs):
1. SampleMask pass (Instruction.cs, FeatureFlags.cs, Decoder.cs, InstEmit.cs, Optimizer.cs):
   - Hogwarts Legacy contains 2,440 SAM/RAM regions across 97 pixel shaders and 77 compute shaders performing
     zero-gradient cube shadow comparisons with a lane-0 quad shuffle. Previously MeloNX logged
     "Shader instruction Sam/Ram is not implemented" and dropped the brackets, leaving Metal to shuffle from
     inactive lane 0 and return 0 on all participating lanes in divergent quads.
   - Emit Instruction.Sam / Instruction.Ram markers (gated by FeatureFlags.SampleMask) and lower matched
     zero-gradient cube shadow comparisons to explicit LOD 0 + local result while removing all Sam/Ram markers
     before codegen (fail-closed on unrecognized regions).
2. Spilled bindless buffer-texture handle recovery (BindlessElimination.cs, Optimizer.cs):
   - Hogwarts Legacy spills combined c[2] descriptor words through thread-local memory (STL/LDL) across 7 compute
     shaders (55 buffer-texture fetches), causing BindlessElimination to fail and zero out those fetches.
   - BindlessElimination.RecoverLocalMemoryHandles (gated by FeatureFlags.Bindless & LocalMemory) traces fixed-word
     LocalMemory loads back to reaching stores across predecessor blocks (failing closed on calls, aliasing stores,
     conflicting handles, or uninitialized paths) before BindlessElimination runs.
3. Exclude embedded compiler constant bank c[1] from GlobalToStorage (GlobalToStorage.cs):
   - On official Switch/Maxwell drivers, c[1] holds shader-embedded literals / jump tables (already avoided in
     BindlessElimination.cs). Excluding c[1] in GlobalToStorage.GetBaseAddressCbWithOffset stops literal+hash spills
     (such as Hogwarts Legacy compute shader 329b62f64273d64b) from turning into bogus unresolved storage bindings.
4. Maxwell FP32 .FMZ (0 * Inf/NaN = 0) and comparison .FTZ denormal flush (InstEmitAluHelper.cs,
   InstEmitFloatArithmetic.cs, InstEmitFloatComparison.cs):
   - Wire op.Fmz == Fmz.Fmz on all 9 FP32 Maxwell Ffma*/Fmul* emitters (testing factors before MultiplyScale and
     applying FMZ before FPSaturate) using integer-bit zero tests ((bits & 0x7fffffff) == 0) that Apple Metal's
     MTLMathModeFast cannot optimize away, with constant-folding fast paths.
   - Wire op.Ftz on all 10 FP32 Maxwell Fcmp*/Fset*/Fsetp* emitters using integer-bit denormal flushing
     ((bits & 0x7fffffff) < 0x00800000), elided against normal non-zero constants, preventing denormals from passing
     sum != 0 guards before 1 / sum -> Inf -> NaN.
5. SPIR-V NMin/NMax/NClamp and EarlyFragmentTests/DepthReplacing validity (SpirvDelegates.cs, SpirvGenerator.cs):
   - Emit GLSL.std.450 NMin / NMax / NClamp instead of FMin / FMax / FClamp so MoltenVK's SPIRV-Cross compiles them
     to Metal precise::min / precise::max / precise::clamp (IEEE minNum/maxNum matching Maxwell FMNMX on NaN).
   - Emit ExecutionMode.EarlyFragmentTests only when the fragment shader does not declare ExecutionMode.DepthReplacing.
6. Host shader cache CodeGenVersion bump (DiskCacheHostStorage.cs):
   - Bump UnscrubbedCodeGenVersion by +1 so existing iPhone host SPIR-V caches retranslate once cleanly from the
     preserved guest shader cache with all fixes active.

No physical iPhone visual, FPS, or RAM gain claimed until measured on device. Fail closed on drift.
"""
from __future__ import annotations

import hashlib
from pathlib import Path

from adapt_session import once

INSTRUCTION = 'src/Ryujinx.Graphics.Shader/IntermediateRepresentation/Instruction.cs'
FEATURE_FLAGS = 'src/Ryujinx.Graphics.Shader/Translation/FeatureFlags.cs'
DECODER = 'src/Ryujinx.Graphics.Shader/Decoders/Decoder.cs'
INST_EMIT = 'src/Ryujinx.Graphics.Shader/Instructions/InstEmit.cs'
INST_EMIT_ALU_HELPER = 'src/Ryujinx.Graphics.Shader/Instructions/InstEmitAluHelper.cs'
INST_EMIT_FLOAT_ARITH = 'src/Ryujinx.Graphics.Shader/Instructions/InstEmitFloatArithmetic.cs'
INST_EMIT_FLOAT_CMP = 'src/Ryujinx.Graphics.Shader/Instructions/InstEmitFloatComparison.cs'
GLOBAL_TO_STORAGE = 'src/Ryujinx.Graphics.Shader/Translation/Optimizations/GlobalToStorage.cs'
BINDLESS_ELIMINATION = 'src/Ryujinx.Graphics.Shader/Translation/Optimizations/BindlessElimination.cs'
OPTIMIZER = 'src/Ryujinx.Graphics.Shader/Translation/Optimizations/Optimizer.cs'
SPIRV_DELEGATES = 'src/Ryujinx.Graphics.Shader/CodeGen/Spirv/SpirvDelegates.cs'
SPIRV_GENERATOR = 'src/Ryujinx.Graphics.Shader/CodeGen/Spirv/SpirvGenerator.cs'
DISK_CACHE_HOST_STORAGE = 'src/Ryujinx.Graphics.Gpu/Shader/DiskCache/DiskCacheHostStorage.cs'

NEW_UPSTREAM_GPU = (
    INSTRUCTION,
    FEATURE_FLAGS,
    DECODER,
    INST_EMIT,
    INST_EMIT_ALU_HELPER,
    INST_EMIT_FLOAT_ARITH,
    INST_EMIT_FLOAT_CMP,
    GLOBAL_TO_STORAGE,
    OPTIMIZER,
    SPIRV_DELEGATES,
)

BASELINE = {
    INSTRUCTION: '9493d26afd4943462d12e0f5fff8dce5569d0a06776e4d504f6322d8b335443e',
    FEATURE_FLAGS: '6f2c2ab94575b2940a42c678bcb76f37875dc7616ee5cb39945135525b0e84c6',
    DECODER: '699049edb12f9042f0697d8b0b94e4683e00b83adac5b2c31c2088d1aca99dc2',
    INST_EMIT: 'a1f5ff712176d6e6f71968be04226efd20313e6883ccf624102916e61d8a2c4c',
    INST_EMIT_ALU_HELPER: '08d172ecfb7fae05780b678a2336a5475fdbe8d0486ca32899090477cf5d6068',
    INST_EMIT_FLOAT_ARITH: '1e4d554dc3c6f068e722033a375ce1de36d9b2b5cee56867dbb10b3e148096e5',
    INST_EMIT_FLOAT_CMP: '64f087436cbabf08134cc7ee018ec0d252f6af6f8d41273193af26bce37b15cb',
    GLOBAL_TO_STORAGE: '5264b335281028b1719250f83105a75912d32608b17367e049b62052a8bda86f',
    BINDLESS_ELIMINATION: '4057506852f41858df7619caaa5cf8febeafa7f1d9502b416e7afa9a3886944a',
    OPTIMIZER: 'f62b3b85ae627c138f33699405cfdef53224b5ff296e418f41af72e4aebb90e9',
    SPIRV_DELEGATES: 'cc46a3bf06671fffa7e3606e11bde1aa2ab0c2ee332b25b0d05231560124c4c3',
    SPIRV_GENERATOR: '29ddb4677ed1448179043edd97c277e34bfa678779a768433b5d764e2f93cf0e',
    DISK_CACHE_HOST_STORAGE: 'f00fd83e09e7db0a26c16dfa6a844125d551239b3ab6c365df606dd18dc3bc13',
}

# 1. Instruction.cs: add Ram and Sam marker opcodes (always removed by SampleMaskPass before codegen)
INST_OLD = '''        PackHalf2x16,
        ReciprocalSquareRoot,
        Return,
        Round,
        ShiftLeft,'''

INST_NEW = '''        PackHalf2x16,
        Ram,
        ReciprocalSquareRoot,
        Return,
        Round,
        Sam,
        ShiftLeft,'''

# 2. FeatureFlags.cs: add SampleMask flag
FF_OLD = '''        Store = 1 << 12,
        VtgAsCompute = 1 << 13,
    }'''

FF_NEW = '''        Store = 1 << 12,
        VtgAsCompute = 1 << 13,
        SampleMask = 1 << 14,
    }'''

# 3. Decoder.cs: set FeatureFlags.SampleMask on InstName.Sam and InstName.Ram
DEC_OLD = '''                    case InstName.Shfl:
                        context.SetUsedFeature(FeatureFlags.Shuffle);
                        break;'''

DEC_NEW = '''                    case InstName.Ram:
                    case InstName.Sam:
                        context.SetUsedFeature(FeatureFlags.SampleMask);
                        break;
                    case InstName.Shfl:
                        context.SetUsedFeature(FeatureFlags.Shuffle);
                        break;'''

# 4. InstEmit.cs: emit Ram and Sam marker operations instead of logging not-implemented
EMIT_RAM_OLD = '''        public static void Ram(EmitterContext context)
        {
            context.GetOp<InstRam>();

            context.TranslatorContext.GpuAccessor.Log("Shader instruction Ram is not implemented.");
        }'''

EMIT_RAM_NEW = '''        public static void Ram(EmitterContext context)
        {
            context.GetOp<InstRam>();

            // RewindBox (adapt_nxnative_hogwarts_shader_fixes, adapted from seedds/nxnative MIT):
            // mark SAM/RAM boundaries for SampleMask zero-gradient cube shadow comparison lowering.
            context.Add(Ryujinx.Graphics.Shader.IntermediateRepresentation.Instruction.Ram, null);
        }'''

EMIT_SAM_OLD = '''        public static void Sam(EmitterContext context)
        {
            context.GetOp<InstSam>();

            context.TranslatorContext.GpuAccessor.Log("Shader instruction Sam is not implemented.");
        }'''

EMIT_SAM_NEW = '''        public static void Sam(EmitterContext context)
        {
            context.GetOp<InstSam>();

            // RewindBox (adapt_nxnative_hogwarts_shader_fixes, adapted from seedds/nxnative MIT):
            // mark SAM/RAM boundaries for SampleMask zero-gradient cube shadow comparison lowering.
            context.Add(Ryujinx.Graphics.Shader.IntermediateRepresentation.Instruction.Sam, null);
        }'''

# 5. InstEmitAluHelper.cs: integer-bit FMZ & FTZ helpers immune to Metal MTLMathModeFast
ALU_OLD = '''    static class InstEmitAluHelper
    {
        public static long GetIntMin(IDstFmt type)'''

ALU_NEW = '''    static class InstEmitAluHelper
    {
        // RewindBox (adapt_nxnative_hogwarts_shader_fixes, adapted from seedds/nxnative MIT):
        // Resolve an FP32 operand to its constant 32-bit IEEE representation (handles Const, RZ, and Copy/Abs/Neg).
        public static bool TryGetConstF32Bits(Operand v, out int bits)
        {
            for (int depth = 0; depth < 8 && v != null; depth++)
            {
                if (v.Type == OperandType.Constant)
                {
                    bits = v.Value;
                    return true;
                }

                if (v.Type == OperandType.Register && v.GetRegister().IsRZ)
                {
                    bits = 0;
                    return true;
                }

                if (v is { Type: OperandType.LocalVariable, AsgOp: Operation op })
                {
                    if (op.Inst == Instruction.Copy)
                    {
                        v = op.GetSource(0);
                        continue;
                    }

                    if (op.Inst == (Instruction.Absolute | Instruction.FP32) &&
                        TryGetConstF32Bits(op.GetSource(0), out int innerAbs))
                    {
                        bits = innerAbs & 0x7fffffff;
                        return true;
                    }

                    if (op.Inst == (Instruction.Negate | Instruction.FP32) &&
                        TryGetConstF32Bits(op.GetSource(0), out int innerNeg))
                    {
                        bits = innerNeg ^ int.MinValue;
                        return true;
                    }
                }

                break;
            }

            bits = 0;
            return false;
        }

        // Normal non-zero float (|c| >= FLT_MIN) or +/-Inf: every denormal compares identically to 0.0 against c.
        public static bool IsNormalNonZeroConstF32(Operand v) =>
            TryGetConstF32Bits(v, out int bits) && (bits & 0x7f800000) != 0 && (bits & 0x7fffffff) <= 0x7f800000;

        // Maxwell .FMZ (multiply-zero mode): a product with a zero factor is +0.0 whatever the other factor
        // (0 * Inf or 0 * NaN gives 0, not NaN). Uses integer-bit zero checks so Metal fast-math cannot fold it away.
        public static Operand FPFmzZeroFactor(EmitterContext context, Operand a, Operand b, out bool alwaysZero)
        {
            alwaysZero = false;

            bool aConst = TryGetConstF32Bits(a, out int aBits);
            bool bConst = TryGetConstF32Bits(b, out int bBits);

            if ((aConst && (aBits & 0x7fffffff) == 0) || (bConst && (bBits & 0x7fffffff) == 0))
            {
                alwaysZero = true;
                return null;
            }

            if (aConst && bConst)
            {
                return null;
            }

            Operand aZero = aConst ? null : context.ICompareEqual(context.BitwiseAnd(a, Const(0x7fffffff)), Const(0));
            Operand bZero = bConst ? null : context.ICompareEqual(context.BitwiseAnd(b, Const(0x7fffffff)), Const(0));

            if (aZero != null && bZero != null)
            {
                return context.BitwiseOr(aZero, bZero);
            }

            return aZero ?? bZero;
        }

        public static Operand FPApplyFmz(EmitterContext context, bool fmz, Operand a, Operand b, Operand res, Operand zeroProduct)
        {
            if (!fmz)
            {
                return res;
            }

            Operand zeroFactor = FPFmzZeroFactor(context, a, b, out bool alwaysZero);
            if (alwaysZero)
            {
                return zeroProduct;
            }

            return zeroFactor != null ? context.ConditionalSelect(zeroFactor, zeroProduct, res) : res;
        }

        // Maxwell .FTZ on FP32 comparisons (FSET/FSETP/FCMP): denormals compare as 0.0 on NVIDIA hardware,
        // whereas Apple GPUs retain FP32 denormals (so guards like sum != 0 let denormals reach 1 / sum -> Inf/NaN).
        // Uses integer-bit magnitude test ((bits & 0x7fffffff) < 0x00800000) so Metal fast-math cannot fold it away.
        public static Operand FlushDenormal(EmitterContext context, Operand v)
        {
            if (TryGetConstF32Bits(v, out int bits))
            {
                return (bits & 0x7fffffff) < 0x00800000 ? ConstF(0) : v;
            }

            Operand isSubnormalOrZero = context.ICompareLessUnsigned(
                context.BitwiseAnd(v, Const(0x7fffffff)),
                Const(0x00800000));
            return context.ConditionalSelect(isSubnormalOrZero, ConstF(0), v);
        }

        public static (Operand A, Operand B) FlushDenormalForCompare(EmitterContext context, Operand a, Operand b, bool ftz)
        {
            if (!ftz)
            {
                return (a, b);
            }

            Operand fa = IsNormalNonZeroConstF32(b) ? a : FlushDenormal(context, a);
            Operand fb = IsNormalNonZeroConstF32(a) ? b : FlushDenormal(context, b);
            return (fa, fb);
        }

        public static long GetIntMin(IDstFmt type)'''

# 6. InstEmitFloatArithmetic.cs: wire op.Fmz == Fmz.Fmz on all 9 FP32 Ffma*/Fmul* emitters
ARITH_CALLS_OLD = '''            EmitFfma(context, Instruction.FP32, srcA, srcB, srcC, op.Dest, op.NegA, op.NegC, op.Sat, op.WriteCC);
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

ARITH_CALLS_NEW = '''            EmitFfma(context, Instruction.FP32, srcA, srcB, srcC, op.Dest, op.NegA, op.NegC, op.Sat, op.WriteCC, fmz: op.Fmz == Fmz.Fmz);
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

ARITH_EMIT_NEW = '''        private static void EmitFfma(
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

# 7. InstEmitFloatComparison.cs: wire op.Ftz on all 10 FP32 Fcmp*/Fset*/Fsetp* emitters
CMP_CALLS_OLD = '''            EmitFcmp(context, op.FComp, srcA, srcB, srcC, op.Dest);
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

CMP_CALLS_NEW = '''            EmitFcmp(context, op.FComp, srcA, srcB, srcC, op.Dest, op.Ftz);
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

CMP_EMIT_OLD = '''        private static void EmitFcmp(EmitterContext context, FComp cmpOp, Operand srcA, Operand srcB, Operand srcC, int rd)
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

CMP_EMIT_NEW = '''        private static void EmitFcmp(EmitterContext context, FComp cmpOp, Operand srcA, Operand srcB, Operand srcC, int rd, bool ftz = false)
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

# 8. GlobalToStorage.cs: exclude embedded compiler constant bank c[1] from storage buffer base addresses
GTS_CONST_OLD = '''        private const int DriverReservedCb = 0;'''

GTS_CONST_NEW = '''        private const int DriverReservedCb = 0;
        // RewindBox (adapt_nxnative_hogwarts_shader_fixes, adapted from seedds/nxnative MIT):
        // c[1] holds shader-embedded compiler literals/jump tables (never storage buffer addresses).
        private const int ShaderConstantsCb = 1;'''

GTS_BASE_OLD = '''                int sbCbSlot = baseAddress.GetCbufSlot();
                int sbCbOffset = baseAddress.GetCbufOffset();

                // We require the offset to be aligned to 1 word (64 bits),
                // since the address size is 64-bit and the GPU only supports aligned memory access.
                if ((sbCbOffset & 1) == 0)'''

GTS_BASE_NEW = '''                int sbCbSlot = baseAddress.GetCbufSlot();
                int sbCbOffset = baseAddress.GetCbufOffset();

                // We require the offset to be aligned to 1 word (64 bits),
                // since the address size is 64-bit and the GPU only supports aligned memory access.
                // Exclude c[1] (embedded shader literals) so literal+hash spills never masquerade as storage bases.
                if (sbCbSlot != ShaderConstantsCb && (sbCbOffset & 1) == 0)'''

# 9. BindlessElimination.cs: recover buffer-texture handles spilled through thread-local memory
BINDLESS_LOCAL_OLD = '''    class BindlessElimination
    {
        public static void RunPass(BasicBlock block, ResourceManager resourceManager, IGpuAccessor gpuAccessor)'''

BINDLESS_LOCAL_NEW = '''    class BindlessElimination
    {
        private readonly record struct LocalWord(int Bank, int Offset);
        private readonly record struct LocalScan(BasicBlock Block, LinkedListNode<INode> Start, LocalWord Word);
        private readonly record struct LocalConstHandle(int Word, int? Other);

        // RewindBox (adapt_nxnative_hogwarts_shader_fixes, adapted from seedds/nxnative MIT):
        // A buffer-texture handle can be spilled to thread-local memory (sometimes across blocks or multiple spills).
        // Recover fixed descriptor words before bindless lowering while preserving original stores and other load uses.
        public static void RecoverLocalMemoryHandles(BasicBlock[] blocks)
        {
            Dictionary<Operation, LocalScan> loads = new();
            List<LinkedListNode<INode>> reads = new();

            foreach (BasicBlock block in blocks)
            {
                for (LinkedListNode<INode> node = block.Operations.First; node != null; node = node.Next)
                {
                    if (node.Value is Operation { Inst: Instruction.Load, StorageKind: StorageKind.LocalMemory, SourcesCount: 2 } load &&
                        load.GetSource(0) is { Type: OperandType.Constant } bank &&
                        load.GetSource(1) is { Type: OperandType.Constant } offset)
                    {
                        loads.Add(load, new LocalScan(block, node.Previous, new LocalWord(bank.Value, offset.Value)));
                    }
                    else if (node.Value is TextureOperation tex &&
                        (tex.Flags & TextureFlags.Bindless) != 0 &&
                        !tex.Inst.IsImage() &&
                        (tex.Type & SamplerType.Mask) == SamplerType.TextureBuffer &&
                        tex.GetSource(0).AsgOp is Operation { Inst: Instruction.Load, StorageKind: StorageKind.LocalMemory })
                    {
                        reads.Add(node);
                    }
                }
            }

            if (reads.Count == 0)
            {
                return;
            }

            Dictionary<Operation, LocalConstHandle?> resolved = new();

            foreach (LinkedListNode<INode> node in reads)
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
            }
        }

        private static LocalConstHandle? FindSpilledConstHandle(LocalScan start, Dictionary<Operation, LocalScan> loads)
        {
            LocalConstHandle? common = null;
            Stack<LocalScan> pending = new();
            HashSet<LocalScan> visited = new();
            pending.Push(start);

            while (pending.TryPop(out LocalScan scan))
            {
                if (!visited.Add(scan))
                {
                    continue;
                }

                Operand stored = null;

                for (LinkedListNode<INode> node = scan.Start; node != null; node = node.Previous)
                {
                    if (node.Value is not Operation op)
                    {
                        continue;
                    }

                    if (op.Inst == Instruction.Call)
                    {
                        return null; // A callee can mutate thread-local memory.
                    }

                    if (op.StorageKind != StorageKind.LocalMemory || op.Inst == Instruction.Load)
                    {
                        continue;
                    }

                    if (op.SourcesCount == 0 || op.GetSource(0).Type != OperandType.Constant)
                    {
                        return null;
                    }

                    if (op.GetSource(0).Value != scan.Word.Bank)
                    {
                        continue;
                    }

                    if (op.SourcesCount < 2 || op.GetSource(1).Type != OperandType.Constant)
                    {
                        return null;
                    }

                    if (op.GetSource(1).Value != scan.Word.Offset)
                    {
                        continue;
                    }

                    if (op.Inst != Instruction.Store || op.SourcesCount != 3)
                    {
                        return null;
                    }

                    stored = op.GetSource(2);
                    break;
                }

                if (stored == null)
                {
                    if (scan.Block.Index == 0 || scan.Block.Predecessors.Count == 0)
                    {
                        return null;
                    }

                    foreach (BasicBlock predecessor in scan.Block.Predecessors)
                    {
                        pending.Push(new LocalScan(predecessor, predecessor.Operations.Last, scan.Word));
                    }
                }
                else if (stored.AsgOp is Operation reload && loads.TryGetValue(reload, out LocalScan previous))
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
        }

        public static void RunPass(BasicBlock block, ResourceManager resourceManager, IGpuAccessor gpuAccessor)'''

# 10. Optimizer.cs: wire SampleMaskPass (at start) and BindlessElimination.RecoverLocalMemoryHandles (before GlobalToStorage)
OPT_RUN_OLD = '''        public static void RunPass(TransformContext context)
        {
            for (int blkIndex = 0; blkIndex < context.Blocks.Length; blkIndex++)
            {
                XmadOptimizer.RunPass(context.Blocks[blkIndex]);
            }

            RunOptimizationPasses(context.Blocks, context.ResourceManager);

            // TODO: Some of those are not optimizations and shouldn't be here.

            GlobalToStorage.RunPass(context.Hfm, context.Blocks, context.ResourceManager, context.GpuAccessor, context.TargetLanguage);'''

OPT_RUN_NEW = '''        public static void RunPass(TransformContext context)
        {
            // RewindBox (adapt_nxnative_hogwarts_shader_fixes, adapted from seedds/nxnative MIT):
            // lower SAM/RAM zero-gradient cube shadow comparisons before optimization removes or reorders them,
            // and unconditionally strip all Sam/Ram markers so codegen never encounters them.
            if (context.UsedFeatures.HasFlag(FeatureFlags.SampleMask))
            {
                RunSampleMaskPass(context.Blocks);
            }

            for (int blkIndex = 0; blkIndex < context.Blocks.Length; blkIndex++)
            {
                XmadOptimizer.RunPass(context.Blocks[blkIndex]);
            }

            RunOptimizationPasses(context.Blocks, context.ResourceManager);

            // TODO: Some of those are not optimizations and shouldn't be here.

            if (context.UsedFeatures.HasFlag(FeatureFlags.Bindless) &&
                context.UsedFeatures.HasFlag(FeatureFlags.LocalMemory))
            {
                BindlessElimination.RecoverLocalMemoryHandles(context.Blocks);
            }

            GlobalToStorage.RunPass(context.Hfm, context.Blocks, context.ResourceManager, context.GpuAccessor, context.TargetLanguage);'''

OPT_HELPER_OLD = '''        private static bool DestHasNoUses(INode node)
        {
            for (int index = 0; index < node.DestsCount; index++)
            {
                Operand dest = node.GetDest(index);

                if (dest != null && dest.UseOps.Count != 0)
                {
                    return false;
                }
            }

            return true;
        }
    }
}'''

OPT_HELPER_NEW = '''        private static bool DestHasNoUses(INode node)
        {
            for (int index = 0; index < node.DestsCount; index++)
            {
                Operand dest = node.GetDest(index);

                if (dest != null && dest.UseOps.Count != 0)
                {
                    return false;
                }
            }

            return true;
        }

        private const int SampleMaskUniformLane = -1;
        private const int SampleMaskQuadShuffle = 0x1c03;

        // RewindBox (adapt_nxnative_hogwarts_shader_fixes, adapted from seedds/nxnative MIT):
        // GLSLC uses SAM/RAM to synthesize a quad for cube shadow comparisons with explicit gradients.
        // With zero gradients, sampling at explicit LOD 0 and using the local lane result avoids Metal
        // returning 0 on all active lanes when quad lane 0 is inactive.
        private static void RunSampleMaskPass(BasicBlock[] blocks)
        {
            foreach (BasicBlock block in blocks)
            {
                LinkedListNode<INode> start = null;

                for (LinkedListNode<INode> node = block.Operations.First; node != null;)
                {
                    LinkedListNode<INode> next = node.Next;

                    if (node.Value is Operation { Inst: Instruction.Sam })
                    {
                        if (start != null)
                        {
                            block.Operations.Remove(start);
                        }

                        start = node;
                    }
                    else if (node.Value is Operation { Inst: Instruction.Ram })
                    {
                        if (start != null)
                        {
                            TryLowerSampleMaskComparison(start.Next, node);
                            block.Operations.Remove(start);
                        }

                        block.Operations.Remove(node);
                        start = null;
                    }

                    node = next;
                }

                if (start != null)
                {
                    block.Operations.Remove(start);
                }
            }
        }

        private static bool TryLowerSampleMaskComparison(LinkedListNode<INode> node, LinkedListNode<INode> end)
        {
            TextureOperation sample = null;
            Operation resultShuffle = null;

            for (; node != end; node = node.Next)
            {
                if (node.Value is TextureOperation texture)
                {
                    if (sample != null ||
                        texture.Inst != Instruction.TextureSample ||
                        texture.Type != (SamplerType.TextureCube | SamplerType.Shadow) ||
                        texture.Flags is not (TextureFlags.Bindless or TextureFlags.None) ||
                        texture.DestsCount != 1)
                    {
                        return false;
                    }

                    sample = texture;
                }
                else if (node.Value is Operation operation && operation.Inst != Instruction.Comment)
                {
                    if (sample == null)
                    {
                        if (operation.Inst != Instruction.Shuffle && !IsSampleMaskPointwise(operation))
                        {
                            return false;
                        }
                    }
                    else
                    {
                        if (resultShuffle != null ||
                            SampleMaskQuadIndex(operation) != 0 ||
                            operation.GetSource(0) != sample.Dest ||
                            (operation.DestsCount > 1 && operation.GetDest(1)?.UseOps.Count > 0))
                        {
                            return false;
                        }

                        resultShuffle = operation;
                    }
                }
            }

            if (sample == null)
            {
                return false;
            }

            int first = resultShuffle == null && sample.Flags == TextureFlags.Bindless ? 1 : 0;
            int endSource = resultShuffle == null ? first + 3 : sample.SourcesCount;
            int? lane = SampleMaskUniformLane;
            Dictionary<Operand, int?> laneOf = new();

            for (int i = first; i < endSource; i++)
            {
                lane = SampleMaskCommonLane(lane, SampleMaskSourceLane(sample.GetSource(i), laneOf, 20));
                if (!lane.HasValue)
                {
                    return false;
                }
            }

            sample.AppendSources(new[] { OperandHelper.ConstF(0) });
            sample.SetLodLevelFlag();

            if (resultShuffle != null)
            {
                if (resultShuffle.DestsCount > 1)
                {
                    resultShuffle.SetDest(1, null);
                }

                resultShuffle.TurnIntoCopy(sample.Dest);
            }

            return true;
        }

        private static bool IsSampleMaskPointwise(Operation op) =>
            op.Inst is Instruction.SwizzleAdd or Instruction.BitwiseOr or Instruction.BitwiseAnd or
                Instruction.ShiftLeft or Instruction.CompareEqual or Instruction.CompareLessU32 or
                Instruction.ConditionalSelect or Instruction.Copy or
                (Instruction.FP32 | Instruction.Add) or (Instruction.FP32 | Instruction.FusedMultiplyAdd) or
                (Instruction.FP32 | Instruction.Absolute) or (Instruction.FP32 | Instruction.Minimum) or
                (Instruction.FP32 | Instruction.Maximum) or (Instruction.FP32 | Instruction.Multiply) or
                (Instruction.FP32 | Instruction.Divide) or (Instruction.FP32 | Instruction.Negate);

        private static int? SampleMaskSourceLane(Operand value, Dictionary<Operand, int?> laneOf, int depth)
        {
            if (value.Type is OperandType.Constant or OperandType.ConstantBuffer)
            {
                return SampleMaskUniformLane;
            }

            if (depth == 0 || value.AsgOp is not Operation op || op.Dest != value)
            {
                return null;
            }

            if (op.Inst == Instruction.Shuffle)
            {
                return SampleMaskQuadIndex(op);
            }

            if (!IsSampleMaskPointwise(op))
            {
                return null;
            }

            if (laneOf.TryGetValue(value, out int? knownLane))
            {
                return knownLane;
            }

            if (op.Inst == Instruction.SwizzleAdd)
            {
                if (op.GetSource(0) is not { Type: OperandType.Constant, Value: 0 } ||
                    op.GetSource(2) is not { Type: OperandType.Constant, Value: 0xcc or 0xf0 })
                {
                    return null;
                }

                return SampleMaskSourceLane(op.GetSource(1), laneOf, depth - 1);
            }

            int? lane = SampleMaskUniformLane;

            for (int i = 0; i < op.SourcesCount && lane.HasValue; i++)
            {
                lane = SampleMaskCommonLane(lane, SampleMaskSourceLane(op.GetSource(i), laneOf, depth - 1));
            }

            laneOf.Add(value, lane);
            return lane;
        }

        private static int? SampleMaskQuadIndex(Operation op) =>
            op.Inst == Instruction.Shuffle &&
            op.SourcesCount == 3 &&
            op.GetSource(1) is { Type: OperandType.Constant, Value: >= 0 and < 4 } lane &&
            op.GetSource(2) is { Type: OperandType.Constant, Value: SampleMaskQuadShuffle }
                ? lane.Value
                : null;

        private static int? SampleMaskCommonLane(int? a, int? b) =>
            a == SampleMaskUniformLane ? b : b == SampleMaskUniformLane || a == b ? a : null;
    }
}'''

# 11. SpirvDelegates.cs: use GlslNMax / GlslNMin / GlslNClamp (IEEE minNum/maxNum -> Metal precise::max/min/clamp)
DEL_MINMAX_OLD = '''            GlslFMax = context.GlslFMax;
            GlslSMax = context.GlslSMax;
            GlslFMin = context.GlslFMin;
            GlslSMin = context.GlslSMin;'''

DEL_MINMAX_NEW = '''            // RewindBox (adapt_nxnative_hogwarts_shader_fixes, adapted from seedds/nxnative MIT):
            // NMin/NMax/NClamp compile via SPIRV-Cross to Metal precise::min/max/clamp (IEEE minNum/maxNum),
            // matching NVIDIA Maxwell FMNMX NaN-consuming semantics instead of undefined fast::min/max/clamp.
            GlslFMax = context.GlslNMax;
            GlslSMax = context.GlslSMax;
            GlslFMin = context.GlslNMin;
            GlslSMin = context.GlslSMin;'''

DEL_CLAMP_OLD = '''            // Ternary
            GlslFClamp = context.GlslFClamp;'''

DEL_CLAMP_NEW = '''            // Ternary
            GlslFClamp = context.GlslNClamp;'''

# 12. SpirvGenerator.cs: never emit EarlyFragmentTests alongside DepthReplacing
SPV_GEN_OLD = '''                    if (context.Info.IoDefinitions.Contains(new IoDefinition(StorageKind.Output, IoVariable.FragmentOutputDepth)))
                    {
                        context.AddExecutionMode(spvFunc, ExecutionMode.DepthReplacing);
                    }

                    if (context.Definitions.EarlyZForce)
                    {
                        context.AddExecutionMode(spvFunc, ExecutionMode.EarlyFragmentTests);
                    }'''

SPV_GEN_NEW = '''                    if (context.Info.IoDefinitions.Contains(new IoDefinition(StorageKind.Output, IoVariable.FragmentOutputDepth)))
                    {
                        context.AddExecutionMode(spvFunc, ExecutionMode.DepthReplacing);
                    }
                    else if (context.Definitions.EarlyZForce)
                    {
                        context.AddExecutionMode(spvFunc, ExecutionMode.EarlyFragmentTests);
                    }'''

# 13. DiskCacheHostStorage.cs: bump host SPIR-V CodeGenVersion so cached Hogwarts shaders retranslate once cleanly
DC_VER_OLD = '''        private const uint UnscrubbedCodeGenVersion = 7353 + 0x5242_0002; // RewindBox: adapt_bindless, adapt_bindless_sources'''

DC_VER_NEW = '''        private const uint UnscrubbedCodeGenVersion = 7353 + 0x5242_0003; // RewindBox: adapt_bindless, adapt_bindless_sources, adapt_nxnative_hogwarts_shader_fixes'''


def apply(source: Path) -> list[Path]:
    paths = {rel: source / rel for rel in BASELINE}
    for rel, expected in BASELINE.items():
        actual = hashlib.sha256(paths[rel].read_bytes()).hexdigest()
        assert actual == expected, f'{rel}: {actual} != {expected}'

    once(paths[INSTRUCTION], INST_OLD, INST_NEW)
    once(paths[FEATURE_FLAGS], FF_OLD, FF_NEW)
    once(paths[DECODER], DEC_OLD, DEC_NEW)
    once(paths[INST_EMIT], EMIT_RAM_OLD, EMIT_RAM_NEW)
    once(paths[INST_EMIT], EMIT_SAM_OLD, EMIT_SAM_NEW)
    once(paths[INST_EMIT_ALU_HELPER], ALU_OLD, ALU_NEW)
    once(paths[INST_EMIT_FLOAT_ARITH], ARITH_CALLS_OLD, ARITH_CALLS_NEW)
    once(paths[INST_EMIT_FLOAT_ARITH], ARITH_EMIT_OLD, ARITH_EMIT_NEW)
    once(paths[INST_EMIT_FLOAT_CMP], CMP_CALLS_OLD, CMP_CALLS_NEW)
    once(paths[INST_EMIT_FLOAT_CMP], CMP_EMIT_OLD, CMP_EMIT_NEW)
    once(paths[GLOBAL_TO_STORAGE], GTS_CONST_OLD, GTS_CONST_NEW)
    once(paths[GLOBAL_TO_STORAGE], GTS_BASE_OLD, GTS_BASE_NEW)
    once(paths[BINDLESS_ELIMINATION], BINDLESS_LOCAL_OLD, BINDLESS_LOCAL_NEW)
    once(paths[OPTIMIZER], OPT_RUN_OLD, OPT_RUN_NEW)
    once(paths[OPTIMIZER], OPT_HELPER_OLD, OPT_HELPER_NEW)
    once(paths[SPIRV_DELEGATES], DEL_MINMAX_OLD, DEL_MINMAX_NEW)
    once(paths[SPIRV_DELEGATES], DEL_CLAMP_OLD, DEL_CLAMP_NEW)
    once(paths[SPIRV_GENERATOR], SPV_GEN_OLD, SPV_GEN_NEW)
    once(paths[DISK_CACHE_HOST_STORAGE], DC_VER_OLD, DC_VER_NEW)

    return list(paths.values())
